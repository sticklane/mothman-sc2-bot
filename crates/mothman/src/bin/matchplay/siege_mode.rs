//! Siege tanks hold visible ground contacts and rejoin operations after contact ends.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    perception::enemy_visible,
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{collections::BTreeMap, num::NonZeroU32};

pub(super) const SOURCE: u32 = 8;
pub(super) const FIRE: u32 = 9;
const TANK: u32 = 33;
pub(super) const SIEGED_TANK: u32 = 32;
const SIEGE: u32 = 388;
const UNSIEGE: u32 = 390;
// ResponseData provides maximum weapon range, but has no minimum-range field.
const MIN_RANGE: f32 = 2.0;
// SC2 rejected explicit attacks between deployed Tanks 14.51 tiles apart
// despite overlapping range plus collision radii. Leave edge shots to auto-fire.
const AIM_MARGIN: f32 = 0.25;
// Ride out brief breaks in vision before spending another transformation.
const CONTACT_GRACE_LOOPS: u32 = 56;
const CONFIRM_LOOPS: u32 = 56;
const RETRY_LOOPS: u32 = 16;
const REJECT_BACKOFF_LOOPS: u32 = 64;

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
    #[cfg(test)]
    pub(super) fn propose(
        &mut self,
        world: &World,
        data: &UnitData,
        external: &mut Vec<Candidate>,
    ) -> Vec<u64> {
        self.propose_with_map(world, data, None, external)
    }

    /// Reserve tanks with a proposed or observed transition, guarding `SiegeMode (388)`
    /// against unpathable or obstructed footprints when `MapInfo` is available (#670).
    pub(super) fn propose_with_map(
        &mut self,
        world: &World,
        data: &UnitData,
        map: Option<&MapInfo>,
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
                    && !enemy.hallucination
                    && enemy.health > 0.
                    && !world.dead_units.contains(&enemy.tag)
            })
            .collect();
        // World keeps only visible non-blips. The center cell can still be
        // fogged at the vision boundary. A mode change targets the Tank
        // itself, but a directed attack needs the stricter visibility check.
        let aim: Vec<_> = targets
            .iter()
            .copied()
            .filter(|e| enemy_visible(world, e))
            .collect();
        let mut excluded = Vec::new();
        let mut siege = Vec::new();
        let mut unsiege = Vec::new();
        let mut packing = Vec::new();

        for tank in tanks {
            let state = self.tanks.entry(tank.tag).or_default();
            let in_range = targets.iter().any(|enemy| can_hit(tank, enemy, range));
            // Pre-siege approaching ground army (>= 2 non-worker combat units at 10.5..=range+2t)
            // ONLY when screened by >= 4 nearby allied combat units (within 9.0t), so isolated
            // rallying tanks never siege up alone in the open and get sniped.
            let allied_screen = if tank.kind == TANK && !in_range {
                world
                    .allies
                    .values()
                    .filter(|ally| {
                        ally.tag != tank.tag
                            && ally.health > 0.
                            && !ally.hallucination
                            && !world.dead_units.contains(&ally.tag)
                            && (ally.x - tank.x).hypot(ally.y - tank.y) <= 9.0
                            && !mothman::perception::worker(ally)
                            && data.units.get(&ally.kind).is_some_and(|k| {
                                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                            })
                    })
                    .count()
            } else {
                0
            };
            let pre_siege = tank.kind == TANK
                && !in_range
                && allied_screen >= 4
                && targets
                    .iter()
                    .filter(|enemy| {
                        let e = edges(tank, enemy);
                        e >= 10.5
                            && e <= range + 2.0
                            && !mothman::perception::worker(enemy)
                            && data
                                .units
                                .get(&enemy.kind)
                                .is_some_and(|k| !k.structure && k.ground_range > 0.0)
                    })
                    .count()
                    >= 2;
            if in_range || pre_siege || (tank.kind == SIEGED_TANK && state.contact.is_none()) {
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
            // SC2 can change the unit type while the morph order still owns it.
            if let Some(ability) = morph_order(tank).or(state.pending.map(|(ability, _)| ability)) {
                if ability == UNSIEGE {
                    packing.push(tank);
                }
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
            let closing = tank.kind == TANK
                && tank
                    .orders
                    .first()
                    .is_some_and(|o| matches!(o.ability, 23 | 3674) && o.point_xy().is_some())
                && targets.iter().any(|enemy| {
                    enemy.kind == SIEGED_TANK
                        && edges(tank, enemy) > range
                        && edges(tank, enemy) <= range + mothman::defense::ESCAPE_STRIDE
                })
                && !targets
                    .iter()
                    .any(|enemy| enemy.kind == SIEGED_TANK && edges(tank, enemy) <= range);
            if tank.kind == SIEGED_TANK
                && !exposed
                && let Some(tag) = counter_fire(tank, range, &aim, world)
            {
                external.push(Candidate {
                    source: FIRE,
                    intent: Intent::Routine,
                    ability: 23,
                    tags: vec![tank.tag],
                    target: Target::Unit(tag),
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
            if tank.kind == TANK
                && (in_range || pre_siege)
                && !exposed
                && !closing
                && map.is_none_or(|m| {
                    mothman::defense::pro_policy::siege_tank_terrain_clear(world, data, m, tank)
                })
            {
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

        // Keep one gun covering each local group while the others pack.
        // Distant groups and Tanks leaving hazards move independently.
        let mut cover = Vec::new();
        unsiege.retain(|tag| {
            let tank = &world.allies[tag];
            let nearby = |other: &&Unit| edges(tank, other) <= range;
            if packing.iter().any(nearby)
                && !cover.iter().any(nearby)
                && !mothman::defense::in_ground_hazard(world, tank)
            {
                cover.push(tank);
                return false;
            }
            packing.push(tank);
            true
        });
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

    /// Back off a tank whose `SiegeMode (388)` order was immediately rejected by SC2
    /// (e.g. `388/208` blocked/unplaceable ground) so it does not spam retries (#670).
    pub(super) fn rejected(&mut self, tick: u32, action: &Action) {
        if let Action::UnitCommand {
            ability: SIEGE,
            tags,
            ..
        } = action
        {
            for tag in tags {
                let state = self.tanks.entry(*tag).or_default();
                state.pending = None;
                state.retry_at = tick.saturating_add(REJECT_BACKOFF_LOOPS);
            }
        }
    }
}

fn morph_order(tank: &Unit) -> Option<u32> {
    tank.orders
        .iter()
        .map(|order| order.ability)
        .find(|a| matches!(*a, SIEGE | UNSIEGE))
}

fn edges(tank: &Unit, enemy: &Unit) -> f32 {
    (tank.x - enemy.x).hypot(tank.y - enemy.y) - tank.radius - enemy.radius
}

pub(super) fn can_hit(tank: &Unit, enemy: &Unit, range: f32) -> bool {
    range > MIN_RANGE && (MIN_RANGE..=range).contains(&edges(tank, enemy))
}

pub fn may_retarget(loaded: bool, queued: bool, idle_or_attack: bool) -> bool {
    loaded && !queued && idle_or_attack
}

// Preserve queued orders and an existing shot into a group. Do not force a shot through friendlies.
fn counter_fire(tank: &Unit, range: f32, targets: &[&Unit], world: &World) -> Option<u64> {
    use mothman::defense::splash_quarters;
    let attack = tank
        .orders
        .first()
        .is_none_or(|order| matches!(order.ability, 23 | 3674));
    if !may_retarget(tank.cooldown <= 0., tank.orders.len() > 1, attack) {
        return None;
    }
    if let Some(order) = tank.orders.first()
        && let Some(current) = targets.iter().find(|u| order.targets_unit(u.tag))
        && can_hit(tank, current, range)
        && (current.kind == SIEGED_TANK
            || targets
                .iter()
                .any(|other| other.tag != current.tag && splash_quarters(current, other) > 0))
    {
        return None;
    }
    targets
        .iter()
        .filter(|enemy| {
            enemy.kind == SIEGED_TANK
                && can_hit(tank, enemy, range - AIM_MARGIN)
                && !world
                    .allies
                    .values()
                    .any(|ally| splash_quarters(enemy, ally) > 0)
        })
        .min_by(|a, b| a.health.total_cmp(&b.health).then(a.tag.cmp(&b.tag)))
        .map(|e| e.tag)
}

pub(super) fn covers(world: &World, data: &UnitData, enemy: &Unit) -> bool {
    if enemy.flying || enemy.lifted() || enemy.cloak == 1 {
        return false;
    }
    let Some(gun) = data.units.get(&SIEGED_TANK) else {
        return false;
    };
    world.allies.values().any(|tank| {
        tank.kind == SIEGED_TANK
            && ready(world, tank)
            && can_hit(tank, enemy, gun.ground_range)
            && !world.in_defender_zone(tank)
            && morph_order(tank).is_none()
    })
}

pub(super) fn ready(world: &World, tank: &Unit) -> bool {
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
    fn artillery_can_replace_a_single_shot_but_keeps_clusters_and_queues() {
        let (mut world, _) = fixture();
        let mut tank = unit(1, SIEGED_TANK, 0.);
        let enemy = unit(4, SIEGED_TANK, 13.75);
        let edge = unit(8, SIEGED_TANK, 14.);
        assert!(can_hit(&tank, &edge, 13.));
        assert_eq!(counter_fire(&tank, 13., &[&edge], &world), None);
        let foot = unit(5, 48, 7.);
        let nearby = unit(6, 48, 8.);
        let shot = Order::unit(23, foot.tag);
        tank.orders.push(shot);
        let targets = [&enemy, &foot];
        assert_eq!(counter_fire(&tank, 13., &targets, &world), Some(4));
        assert_eq!(
            counter_fire(&tank, 13., &[&enemy, &foot, &nearby], &world),
            None
        );
        tank.cooldown = 1.;
        assert_eq!(counter_fire(&tank, 13., &targets, &world), None);
        tank.cooldown = 0.;
        tank.orders.push(shot);
        assert_eq!(counter_fire(&tank, 13., &targets, &world), None);
        tank.orders.pop();
        tank.orders[0].ability = UNSIEGE;
        assert_eq!(counter_fire(&tank, 13., &targets, &world), None);
        tank.orders.clear();
        world.allies.insert(7, unit(7, 48, 13.));
        assert_eq!(counter_fire(&tank, 13., &targets, &world), None);
        assert!(!can_hit(&tank, &unit(8, 32, 2.99), 13.));
        assert!(!can_hit(&tank, &unit(8, 32, 14.01), 13.));
    }

    #[test]
    fn only_a_deployed_gun_with_a_real_shot_can_cover_the_approach() {
        let (mut world, data) = fixture();
        let mut target = unit(6, 74, 10.);
        assert!(!covers(&world, &data, &target));
        world.allies.get_mut(&1).unwrap().kind = SIEGED_TANK;
        assert!(covers(&world, &data, &target));
        for x in [1., 15.] {
            target.x = x;
            assert!(!covers(&world, &data, &target));
        }
        target.x = 10.;
        target.cloak = 1;
        assert!(!covers(&world, &data, &target));
        target.cloak = 0;
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: UNSIEGE,
            ..Order::default()
        });
        assert!(!covers(&world, &data, &target));
        world.allies.get_mut(&1).unwrap().orders[0].ability = SIEGE;
        assert!(!covers(&world, &data, &target));
        world.allies.get_mut(&1).unwrap().orders.clear();
        world.dead_units.push(1);
        assert!(!covers(&world, &data, &target));
    }

    #[test]
    fn a_current_contact_at_the_vision_edge_allows_deployment_but_not_a_target_order() {
        let (mut world, data) = fixture();
        // A one-row player visibility image with the enemy center in fog.
        let mut image = vec![8, 8, 18, 4, 8, 16, 16, 1, 26, 16];
        image.extend([1; 16]);
        for field in [1, 3, 5, 3, 10] {
            image.splice(0..0, [field << 3 | 2, image.len() as u8]);
        }
        world.visibility_map = World::decode(&image, 1).unwrap().visibility_map;
        world.enemies.insert(6, unit(6, SIEGED_TANK, 10.));
        assert_eq!(world.visibility(10., 0.), Some(1));
        let mut controller = SiegeMode::default();
        let mut orders = Vec::new();
        assert_eq!(controller.propose(&world, &data, &mut orders), [1]);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SIEGE);
        world.allies.get_mut(&1).unwrap().kind = SIEGED_TANK;
        orders.clear();
        controller.propose(&world, &data, &mut orders);
        assert!(orders.is_empty());
        world.visibility_map = None;
        controller.propose(&world, &data, &mut orders);
        assert_eq!(orders[0].target, Target::Unit(6));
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
    fn a_new_unit_type_does_not_release_an_unfinished_morph() {
        let (mut world, data) = fixture();
        let mut controller = SiegeMode::default();
        let mut external = Vec::new();
        for (kind, ability) in [(SIEGED_TANK, SIEGE), (TANK, UNSIEGE)] {
            if kind == TANK {
                world.enemies.insert(4, unit(4, 48, 8.));
            }
            let tank = world.allies.get_mut(&1).unwrap();
            tank.kind = kind;
            tank.orders = vec![Order {
                ability,
                ..Order::default()
            }];
            assert_eq!(controller.propose(&world, &data, &mut external), [1]);
            assert!(external.is_empty());
        }
        world.allies.get_mut(&1).unwrap().orders.clear();
        controller.propose(&world, &data, &mut external);
        assert_eq!(external[0].ability, SIEGE);
    }

    #[test]
    fn newly_observed_sieged_tank_waits_contact_grace_before_unsieging() {
        let (mut world, data) = fixture();
        world.allies.get_mut(&1).unwrap().kind = SIEGED_TANK;
        let mut controller = SiegeMode::default();
        let mut external = Vec::new();
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert!(external.is_empty());
        world.tick = CONTACT_GRACE_LOOPS - 4;
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert!(external.is_empty());
        world.tick = CONTACT_GRACE_LOOPS;
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].ability, UNSIEGE);
    }

    #[test]
    fn keeps_one_gun_until_nearby_tanks_finish_packing() {
        let (mut world, data) = fixture();
        for (tag, x) in [(1, 0.), (3, 30.), (4, 2.), (5, 4.)] {
            world.allies.insert(tag, unit(tag, SIEGED_TANK, x));
        }
        let mut controller = SiegeMode::default();
        let mut external = Vec::new();
        assert_eq!(
            controller.propose(&world, &data, &mut external),
            [1, 3, 4, 5]
        );
        assert!(external.is_empty());
        world.tick = CONTACT_GRACE_LOOPS;
        assert_eq!(
            controller.propose(&world, &data, &mut external),
            [1, 3, 4, 5]
        );
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].ability, UNSIEGE);
        assert_eq!(external[0].tags, [1, 3, 5]);
        controller.accepted(world.tick, &morph(UNSIEGE, vec![1, 3, 5]));
        external.clear();
        world.tick += 4;
        controller.propose(&world, &data, &mut external);
        assert!(external.is_empty());

        // The distant Tank is still packing when the local group finishes.
        for tag in [1, 5] {
            world.allies.get_mut(&tag).unwrap().kind = TANK;
        }
        world.allies.get_mut(&5).unwrap().orders.push(Order {
            ability: UNSIEGE,
            ..Order::default()
        });
        world.tick += 4;
        assert_eq!(controller.propose(&world, &data, &mut external), [3, 4, 5]);
        assert!(external.is_empty());
        world.allies.get_mut(&5).unwrap().orders.clear();
        world.tick += 4;
        controller.propose(&world, &data, &mut external);
        assert_eq!(external[0].tags, [4]);
    }

    #[test]
    fn overlapping_hazards_do_not_leave_a_rear_guard_behind() {
        let (mut world, data) = fixture();
        world.allies.insert(1, unit(1, SIEGED_TANK, 0.));
        world.allies.insert(3, unit(3, SIEGED_TANK, 2.));
        world.effects.push(mothman::world::Effect {
            id: 7,
            alliance: 4,
            positions: vec![(1., 0.)],
            ..Default::default()
        });
        let mut controller = SiegeMode::default();
        let mut external = Vec::new();
        controller.propose(&world, &data, &mut external);
        assert!(external.is_empty());
        world.tick = CONTACT_GRACE_LOOPS;
        controller.propose(&world, &data, &mut external);
        assert_eq!(external[0].ability, UNSIEGE);
        assert_eq!(external[0].tags, [1, 3]);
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

    #[test]
    fn pre_sieges_approaching_ground_combat_group_before_they_close() {
        let (mut world, mut data) = fixture();
        world.allies.get_mut(&3).unwrap().x = 40.;
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                ..UnitType::default()
            },
        );
        data.units.insert(
            110,
            UnitType {
                ground_range: 4.0,
                ..UnitType::default()
            },
        );
        // Unscreened Tank (only 1 fixture Marine `2` nearby) must NOT pre-siege at 14.5t.
        world.enemies.insert(10, unit(10, 110, 14.5));
        world.enemies.insert(11, unit(11, 110, 14.8));
        let mut controller = SiegeMode::default();
        let mut external = Vec::new();
        assert!(controller.propose(&world, &data, &mut external).is_empty());
        // With 2 more Marines (total 3 nearby Marines < 4 screen), still does not pre-siege.
        for i in 0..2u64 {
            world
                .allies
                .insert(20 + i, unit(20 + i, 48, 2.0 + i as f32 * 0.5));
        }
        assert!(controller.propose(&world, &data, &mut external).is_empty());
        // With 4th nearby Marine within 9.0t screen, Tank pre-sieges cleanly!
        world.allies.insert(22, unit(22, 48, 4.0));
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert_eq!(external[0].ability, SIEGE);
    }

    #[test]
    fn w21_siege_reject_backoff_and_map_guard_prevent_388_208_spam() {
        let make_map = |pathing: [u8; 32]| {
            let mut raw = vec![
                0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
            ];
            raw.extend(pathing);
            MapInfo::decode(&raw).unwrap()
        };
        let (mut world, data) = fixture();
        world.enemies.insert(10, unit(10, 48, 10.0));
        let mut controller = SiegeMode::default();
        let mut external = Vec::new();
        // Unpathable map prevents emitting 388 entirely.
        let unpathable = make_map([0x00; 32]);
        assert!(
            controller
                .propose_with_map(&world, &data, Some(&unpathable), &mut external)
                .is_empty()
        );
        assert!(external.is_empty());

        // Pathable map emits 388; after a 388 reject, tank backs off for REJECT_BACKOFF_LOOPS.
        let pathable = make_map([0xff; 32]);
        world.allies.get_mut(&1).unwrap().x = 5.0;
        world.allies.get_mut(&1).unwrap().y = 5.0;
        world.enemies.get_mut(&10).unwrap().x = 12.0;
        world.enemies.get_mut(&10).unwrap().y = 5.0;
        assert_eq!(
            controller.propose_with_map(&world, &data, Some(&pathable), &mut external),
            [1]
        );
        assert_eq!(external[0].ability, SIEGE);
        controller.rejected(
            world.tick,
            &Action::UnitCommand {
                ability: SIEGE,
                target: Target::None,
                tags: vec![1],
                queue: false,
            },
        );
        external.clear();
        world.tick += 16;
        assert!(
            controller
                .propose_with_map(&world, &data, Some(&pathable), &mut external)
                .is_empty()
        );
        world.tick += REJECT_BACKOFF_LOOPS;
        assert_eq!(
            controller.propose_with_map(&world, &data, Some(&pathable), &mut external),
            [1]
        );
    }
}
