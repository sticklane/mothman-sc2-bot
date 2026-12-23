//! Allow a short approach to a defender when the current structure can wait.
use super::{
    ATTACK, Hazard, Intent, MapInfo, Order, Proposal, STRIDE, Unit, UnitData, World, by_distance,
    direction, distance_sq, in_reach, opens_hazards, split_fire, step, targetable, walkable,
    weapon_range, xy,
};
use std::collections::BTreeMap;

/// Only a member of this fight may justify interrupting a structure attack.
pub fn can_intercept(finish: bool, threatened: bool, safe_step: bool) -> bool {
    !finish && threatened && safe_step
}

/// Only an existing target can be retained with follow-up orders.
pub fn eligible_target(
    keep_worker: bool,
    worker: bool,
    same: bool,
    on_structure: bool,
    queued: bool,
) -> bool {
    (keep_worker && worker && same) || (!keep_worker && !queued && (same || on_structure))
}

pub(super) struct Contact<'a> {
    pub world: &'a World,
    pub data: &'a UnitData,
    pub map: &'a MapInfo,
    pub enemies: &'a [&'a Unit],
    pub hazards: &'a [Hazard],
    pub group: &'a [u64],
}

impl Contact<'_> {
    // Use local support, not the global number of units in the group.
    fn supported(&self, actor: &Unit, worker: &Unit) -> bool {
        self.group
            .iter()
            .filter_map(|t| self.world.allies.get(t))
            .any(|ally| {
                if actor.tag == ally.tag
                    || ally.health <= 0.
                    || ally.hallucination
                    || ally.lifted()
                    || !ally.orders.first().is_some_and(|o| {
                        matches!(o.ability, ATTACK | 3674) && o.target == worker.tag
                    })
                {
                    return false;
                }
                let Some(kind) = self.data.units.get(&ally.kind) else {
                    return false;
                };
                let range = weapon_range(kind, worker);
                let contact = f64::from(range + ally.radius + worker.radius);
                range > 0.
                    && (in_reach(ally, kind, worker)
                        || (kind.movement_speed > 0.
                            && distance_sq(xy(ally), xy(worker)) <= (contact + STRIDE).powi(2)
                            && distance_sq(xy(ally), xy(worker)) > contact.powi(2)))
            })
    }

    pub fn redirect(
        &self,
        building: &Unit,
        tags: &mut Vec<u64>,
        proposals: &mut Vec<Proposal>,
        keep_worker: bool,
    ) {
        // Intervene only in an existing duel. Let the ordinary focus
        // policy handle first shots and the decision to finish a building.
        let volley: Vec<_> = tags.iter().map(|tag| &self.world.allies[tag]).collect();
        let finish = split_fire::lethal_prefix(self.data, building, &volley).is_some();
        let mut close = BTreeMap::<u64, Vec<u64>>::new();
        tags.retain(|tag| {
            let unit = &self.world.allies[tag];
            let kind = &self.data.units[&unit.kind];
            if unit.flying || kind.movement_speed <= 0. {
                return true;
            }
            let Some(order) = unit.orders.first() else {
                return true;
            };
            if !matches!(order.ability, ATTACK | 3674) || order.target == 0 {
                return true;
            }
            let prior = order.target;
            let target = self
                .enemies
                .iter()
                .copied()
                .filter(|enemy| {
                    let Some(foe) = self.data.units.get(&enemy.kind) else {
                        return false;
                    };
                    if !eligible_target(
                        keep_worker,
                        crate::perception::worker(enemy),
                        prior == enemy.tag,
                        prior == building.tag,
                        unit.orders.len() > 1,
                    ) || foe.structure
                        || !targetable(enemy)
                        || foe.ground_range <= 0.
                        || weapon_range(kind, enemy) <= 0.
                    {
                        return false;
                    }
                    let start = xy(unit);
                    let gap = distance_sq(start, xy(enemy)).sqrt()
                        - f64::from(unit.radius + enemy.radius + weapon_range(kind, enemy));
                    if !(gap > 0. && gap <= STRIDE) {
                        return false;
                    }
                    let end = step(start, direction(start, xy(enemy)), gap);
                    let clear = Hazard {
                        point: xy(building),
                        radius: f64::from(building.radius),
                    };
                    let safe = walkable(self.map, start, end)
                        && opens_hazards(start, end, unit, self.hazards)
                        && opens_hazards(start, end, unit, &[clear]);
                    // Decline the retarget. Keep the existing attack and its
                    // queued follow-ups without issuing a fresh command.
                    if keep_worker {
                        return !finish && safe && self.supported(unit, enemy);
                    }
                    let threatened = self
                        .group
                        .iter()
                        .filter_map(|t| self.world.allies.get(t))
                        .any(|ally| {
                            !ally.flying
                                && !ally.lifted()
                                && ally.health > 0.
                                && !ally.hallucination
                                && ally.health + ally.shield < ally.health_max + ally.shield_max
                                && in_reach(enemy, foe, ally)
                        });
                    can_intercept(finish, threatened, safe)
                })
                .min_by(|a, b| {
                    (b.tag == prior)
                        .cmp(&(a.tag == prior))
                        .then_with(|| by_distance(xy(unit), a, b))
                });
            let Some(enemy) = target else { return true };
            if prior != enemy.tag {
                close.entry(enemy.tag).or_default().push(*tag);
            }
            false
        });
        for (target, tags) in close {
            proposals.push(Proposal {
                tags,
                order: Order {
                    ability: ATTACK,
                    target,
                    point: None,
                },
                intent: Intent::Routine,
            });
        }
    }
}

/// Restrict the decision to the assigned encounter under player vision.
/// Check a ready volley first. Optionally also estimate the full race.
/// Missing data leaves the operation undecided.
pub fn defended_structure(
    world: &World,
    data: &UnitData,
    actors: &[u64],
    contacts: &[u64],
    sustained: bool,
) -> Option<bool> {
    let group: Vec<_> = actors
        .iter()
        .filter_map(|t| world.allies.get(t))
        .filter(|u| !u.lifted() && !u.hallucination && u.health > 0.)
        .collect();
    let visible: Vec<_> = contacts
        .iter()
        .filter_map(|t| world.enemies.get(t))
        .filter(|u| {
            !u.hallucination
                && u.cloak != 1
                && u.health > 0.
                && targetable(u)
                && crate::perception::enemy_visible(world, u)
        })
        .collect();
    if !visible.iter().any(|enemy| {
        data.units.get(&enemy.kind).is_some_and(|foe| {
            !foe.structure && group.iter().any(|a| super::in_reach(enemy, foe, a))
        })
    }) {
        return None;
    }
    let mut finish = None;
    let defenders: Vec<_> = visible
        .iter()
        .copied()
        .filter(|u| {
            data.units
                .get(&u.kind)
                .is_some_and(|k| !k.structure || !k.weapons.is_empty())
        })
        .collect();
    if sustained && !defenders.is_empty() {
        // A weak defender may fall before we suffer another casualty.
        // Use only shooters already in reach of that specific victim.
        let next_loss = first_in_reach_loss(&defenders, &group, data);
        let next_kill = first_in_reach_loss(&group, &defenders, data);
        if next_kill
            .zip(next_loss)
            .is_some_and(|(kill, loss)| kill <= loss)
            && visible
                .iter()
                .any(|u| data.units.get(&u.kind).is_some_and(|k| k.structure))
        {
            return Some(true);
        }
    }
    for building in visible
        .iter()
        .filter(|b| data.units.get(&b.kind).is_some_and(|k| k.structure))
    {
        let shooters: Vec<_> = group
            .iter()
            .copied()
            .filter(|a| {
                a.cooldown <= super::READY_COOLDOWN
                    && data
                        .units
                        .get(&a.kind)
                        .is_some_and(|k| super::in_reach(a, k, building))
            })
            .collect();
        if split_fire::lethal_prefix(data, building, &shooters).is_some() {
            return Some(true);
        }
        if sustained && crate::engagement::can_finish_raid(&group, &defenders, building, data)? {
            return Some(true);
        }
        finish = Some(false);
    }
    finish
}

fn first_in_reach_loss(shooters: &[&Unit], targets: &[&Unit], data: &UnitData) -> Option<f32> {
    targets
        .iter()
        .filter_map(|target| {
            let ready: Vec<_> = shooters
                .iter()
                .copied()
                .filter(|actor| {
                    data.units
                        .get(&actor.kind)
                        .is_some_and(|k| super::in_reach(actor, k, target))
                })
                .collect();
            crate::engagement::exposure(&ready, &[target], data).map(|(time, _)| time)
        })
        .min_by(f32::total_cmp)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::{UnitType, Weapon};

    #[test]
    fn next_kill_only_counts_weapons_within_range_of_that_victim() {
        let mut data = UnitData::default();
        data.units.insert(
            1,
            UnitType {
                ground_range: 2.,
                weapons: vec![Weapon {
                    attacks: 1,
                    speed: 1.,
                    range: 2.,
                    target_type: 1,
                    damage: 5.,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        let actor = |tag, x, health| Unit {
            tag,
            kind: 1,
            x,
            health,
            ..Default::default()
        };
        let a = actor(1, 0., 20.);
        let b = actor(2, 4., 20.);
        let distant = actor(3, 10., 1.);
        let close = actor(4, 1., 15.);
        let middle = actor(5, 2., 15.);
        let time = |targets: &[&Unit]| first_in_reach_loss(&[&a, &b], targets, &data);
        assert_eq!(time(&[&distant]), None);
        assert_eq!(time(&[&distant, &close]), Some(3.));
        assert_eq!(time(&[&middle, &close]), Some(1.5));
    }
}
