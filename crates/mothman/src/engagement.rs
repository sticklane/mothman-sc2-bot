//! Estimate a local exchange from the current observation and match data.
//! These are sustained-fire estimates, assuming every shooter can focus the
//! same target. They omit movement, cooldown phase, upgrades, healing and spells.
//! The caller chooses the local participants and whether conceding ground is safe.

use crate::world::{Unit, UnitData, UnitType, Weapon, World};
use serde::Serialize;
use std::collections::HashSet;

/// Damage and observed approach directions since the preceding observation.
/// A missing ally may be in a transport. Only explicit deaths count.
#[derive(Default)]
pub struct Pressure {
    beam_headings: Vec<(u64, f32, f32)>,
    hits: HashSet<u64>,
    moving: HashSet<u64>,
}

impl Pressure {
    pub fn between(before: &World, now: &World) -> Self {
        if now.tick <= before.tick {
            return Self::default();
        }
        let mut hits: HashSet<_> = now
            .dead_units
            .iter()
            .copied()
            .filter(|tag| before.allies.contains_key(tag))
            .collect();
        let mut moving = HashSet::new();
        for (tag, a) in &before.allies {
            if let Some(b) = now
                .allies
                .get(tag)
                .filter(|b| a.kind == b.kind && a.health + a.shield > b.health + b.shield)
            {
                hits.insert(*tag);
                if (a.x, a.y) != (b.x, b.y) {
                    moving.insert(*tag);
                }
            }
        }
        let mut beam_headings = Vec::new();
        // Larger gaps can hide a turn or a change of target.
        if now.tick - before.tick <= 4 {
            for u in crate::perception::visible_beams(now) {
                let Some(old) = before
                    .enemies
                    .get(&u.tag)
                    .filter(|a| a.kind == u.kind && crate::perception::enemy_visible(before, a))
                else {
                    continue;
                };
                let (dx, dy) = (u.x - old.x, u.y - old.y);
                let length = dx.hypot(dy);
                if length > 0. {
                    beam_headings.push((u.tag, dx / length, dy / length));
                }
            }
        }
        Self {
            hits,
            moving,
            beam_headings,
        }
    }

    /// The observed heading passes through the combined collision radii.
    /// It suggests a pursuit without assuming access to enemy orders.
    pub(crate) fn beam_approaching(&self, enemy: &Unit, target: &Unit) -> bool {
        let (x, y) = (target.x - enemy.x, target.y - enemy.y);
        self.beam_headings.iter().any(|&(tag, dx, dy)| {
            tag == enemy.tag
                && dx * x + dy * y > 0.
                && (dx * y - dy * x).abs() <= target.radius + enemy.radius
        })
    }

    pub fn moving_when_hit(&self, tag: u64) -> bool {
        self.moving.contains(&tag)
    }

    pub fn affects(&self, tags: &[u64]) -> bool {
        tags.iter().any(|t| self.hits.contains(t))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
pub struct Exchange {
    pub first_loss: f32,
    pub first_kill: f32,
    /// Time to exhaust each side if the starting attackers kept firing.
    pub allied_endurance: f32,
    pub enemy_endurance: f32,
    /// Some contacts involve only the leading elements of two forces.
    pub local_disadvantage: Option<bool>,
}

impl Exchange {
    /// Only consider a retreat for an uncommitted encounter. The operation
    /// controller owns objectives and the movement planner checks routes.
    pub fn prefer_exit(&self, may_yield: bool) -> bool {
        may_yield
            && self.allied_endurance < self.enemy_endurance
            && self.local_disadvantage != Some(false)
    }
}

/// Only consider an elective step after the group is allowed to yield.
/// Existing work and hazards take precedence over this maneuver.
pub fn reload_step(reloading: bool, exposed: bool, busy: bool, hazard: bool) -> bool {
    reloading && exposed && !busy && !hazard
}

/// The operation must already be a raid where leaving is an option.
/// Risk can be a confirmed loss or fresh damage during a losing breach.
pub fn end_raid(at_risk: bool, killed: bool, defended: bool, finish: bool) -> bool {
    at_risk && !killed && defended && !finish
}

/// Per unit, for the lifetime of a single withdraw-and-release operation.
/// The proposed and admitted selections may differ within a squad.
pub fn released(prior: bool, selected: bool, admitted: bool, accepted: bool) -> bool {
    prior || (selected && admitted && accepted)
}

pub(crate) fn damage_per_hit(weapon: &Weapon, target: &UnitType) -> Option<(f32, f32)> {
    if weapon.attacks == 0 || weapon.damage <= 0. {
        return None;
    }
    let damage = weapon.damage
        + weapon
            .bonuses
            .iter()
            .filter(|(kind, _)| target.attributes.contains(kind))
            .map(|(_, extra)| *extra)
            .sum::<f32>();
    (damage.is_finite() && damage > 0. && target.armor.is_finite())
        .then_some((damage, (damage - target.armor).max(0.5)))
}

fn rates(weapon: &Weapon, target: &UnitType) -> Option<(f32, f32)> {
    if weapon.speed <= 0. {
        return None;
    }
    let (shield, life) = damage_per_hit(weapon, target)?;
    let frequency = weapon.attacks as f32 / weapon.speed;
    let shield = frequency * shield;
    let life = frequency * life;
    (shield.is_finite() && life.is_finite() && shield > 0. && life > 0.).then_some((shield, life))
}

pub(crate) fn exposure(
    shooters: &[&Unit],
    targets: &[&Unit],
    data: &UnitData,
) -> Option<(f32, f32)> {
    focused_fire(shooters, targets, data, false)
}

/// Include covering fire, but only test the risk to new responders.
/// A wounded ally already in the fight should not veto its own rescue.
pub fn can_intercept(
    group: &[&Unit],
    responding: &[&Unit],
    raid: &[&Unit],
    data: &UnitData,
) -> bool {
    if group.is_empty() || responding.is_empty() || raid.is_empty() {
        return false;
    }
    let Some((_, clear)) = exposure(group, raid, data) else {
        return false;
    };
    let Some((loss, _)) = focused_fire(raid, responding, data, true) else {
        return false;
    };
    clear < loss
}

/// Can the group clear the raid while both the group and the hall survive?
/// Assume concentrated fire from the raiders and delay all response damage
/// until the last reinforcement arrives. Times are normal game seconds.
pub fn can_relieve(
    group: &[&Unit],
    raid: &[&Unit],
    hall: &Unit,
    arrival: f32,
    next_arrival: Option<f32>,
    data: &UnitData,
) -> bool {
    let Some((_, clear)) = exposure(group, raid, data) else {
        return false;
    };
    let Some((first, endurance)) = focused_fire(raid, group, data, true) else {
        return false;
    };
    let Some((deadline, _)) = focused_fire(raid, &[hall], data, true) else {
        return false;
    };
    // Prefer enough cover to win even as defenders fall in sequence.
    // If no one else can join before first loss and still save the hall,
    // judge both sides under the same sustained fire assumption.
    let support = next_arrival.is_some_and(|t| t <= arrival + first && t + clear < deadline);
    // A raid that cannot damage a flying hall gives us time to wait for
    // a group that can win even if the first defenders go down.
    let window = if support || deadline.is_infinite() {
        (first + endurance) * 0.5
    } else {
        endurance
    };
    arrival >= 0. && arrival + clear < deadline && clear < window
}

pub(crate) fn focused_fire(
    shooters: &[&Unit],
    targets: &[&Unit],
    data: &UnitData,
    air_raid: bool,
) -> Option<(f32, f32)> {
    let mut total = 0.;
    let mut earliest = f32::INFINITY;
    for target in targets {
        let victim = data.units.get(&target.kind)?;
        let mut shield = 0.;
        let mut life = 0.;
        for shooter in shooters {
            // Do not add two alternative weapon modes as if both fired together.
            let kind = data.units.get(&shooter.kind)?;
            let weapons = if air_raid {
                crate::perception::raid_weapons(shooter, kind)?
            } else {
                &kind.weapons
            };
            let mut choices = weapons.iter().filter(|w| {
                w.target_type == 3 || w.target_type == if target.flying { 2 } else { 1 }
            });
            let Some(weapon) = choices.next() else {
                continue;
            };
            if choices.next().is_some() {
                return None;
            }
            let (s, h) = rates(weapon, victim)?;
            shield += s;
            life += h;
        }
        if air_raid && target.flying && shield == 0. && life == 0. {
            continue;
        }
        if shield <= 0. || life <= 0. {
            return None;
        }
        let time = target.shield / shield + target.health / life;
        earliest = earliest.min(time);
        total += time;
    }
    (total.is_finite() && earliest > 0.).then_some((earliest, total))
}

/// Consider a flank only when the group can win but risks a casualty
/// while closing. Use the slowest arrival from the edge of enemy range
/// and sustained damage without splash, upgrades or pathing delays.
pub fn exposed_approach(group: &[&Unit], gun: &Unit, data: &UnitData) -> Option<bool> {
    let range = data.units.get(&gun.kind)?.ground_range;
    let mut delay = 0_f32;
    for unit in group {
        let kind = data.units.get(&unit.kind)?;
        if kind.movement_speed <= 0. || kind.ground_range <= 0. {
            return None;
        }
        delay = delay.max((range - kind.ground_range) / kind.movement_speed);
    }
    let (first_loss, ours) = exposure(&[gun], group, data)?;
    let (_, theirs) = exposure(group, &[gun], data)?;
    Some(first_loss <= delay && ours > delay + theirs)
}

/// Optimistic race between the remaining force and the defended objective.
/// Reevaluate as units die. This assumes sustained fire and ignores blocking.
pub(crate) fn can_finish_raid(
    actors: &[&Unit],
    defenders: &[&Unit],
    objective: &Unit,
    data: &UnitData,
) -> Option<bool> {
    if actors.is_empty() || defenders.is_empty() {
        return None;
    }
    let (_, endurance) = exposure(defenders, actors, data)?;
    let (finish, _) = exposure(actors, &[objective], data)?;
    Some(finish <= endurance)
}

/// Let a close ground fight continue. The remaining reload of an enemy
/// defense is unknown, so allow up to one more firing interval before
/// withdrawing. This assumes sustained focus fire by the surviving group.
pub fn can_break_ground_defense(actors: &[&Unit], gun: &Unit, data: &UnitData) -> Option<bool> {
    let weapon = data
        .units
        .get(&gun.kind)?
        .weapons
        .iter()
        .find(|w| matches!(w.target_type, 1 | 3))?;
    let (_, endurance) = exposure(&[gun], actors, data)?;
    let (finish, _) = exposure(actors, &[gun], data)?;
    Some(finish <= endurance + weapon.speed)
}

/// Test sustained damage against both current vitals and construction
/// during the attackers' estimated lifetime. Rates use SC2 game seconds.
/// Full maximum life and shields over the whole build give a conservative
/// estimate because the structure starts with some life already present.
pub fn can_finish_site(
    actors: &[&Unit],
    defenders: &[&Unit],
    site: &Unit,
    data: &UnitData,
    progress_per_second: Option<f32>,
) -> Option<bool> {
    if site.progress >= 1. {
        return can_finish_raid(actors, defenders, site, data);
    }
    let rate = progress_per_second?;
    if actors.is_empty()
        || defenders.is_empty()
        || !rate.is_finite()
        || rate < 0.
        || !(0.0..1.0).contains(&site.progress)
        || site.health_max <= 0.
    {
        return None;
    }
    let (_, endurance) = exposure(defenders, actors, data)?;
    let growth = (rate * endurance).min(1. - site.progress);
    let mut future = site.clone();
    future.health += growth * site.health_max;
    future.shield += growth * site.shield_max;
    let (finish, _) = exposure(actors, &[&future], data)?;
    Some(finish <= endurance)
}

/// Unsupported contacts remain undecided. In particular, a missing or
/// spell-only weapon profile must never be treated as a harmless enemy.
pub fn estimate(allies: &[&Unit], enemies: &[&Unit], data: &UnitData) -> Option<Exchange> {
    if allies.is_empty() || enemies.is_empty() {
        return None;
    }
    let mut tags = std::collections::HashSet::new();
    for u in allies.iter().chain(enemies) {
        if !tags.insert(u.tag)
            || u.hallucination
            || u.health <= 0.
            || !u.health.is_finite()
            || u.shield < 0.
            || !u.shield.is_finite()
            // Deployed weapons can have an arc, a target zone or dead space
            // that raw weapon range alone cannot describe.
            || data.units.get(&u.kind)?.movement_speed <= 0.
            || data.units.get(&u.kind)?.weapons.is_empty()
        {
            return None;
        }
    }
    let (first_loss, allied_endurance) = exposure(enemies, allies, data)?;
    let (first_kill, enemy_endurance) = exposure(allies, enemies, data)?;
    // The initial estimate assumes everyone can concentrate fire. A distant
    // supporting group may change it before that group can land a single hit.
    // Check current firing positions separately. Before first contact only
    // the full-force estimate is available.
    let in_reach = |actor: &Unit, targets: &[&Unit]| {
        let kind = &data.units[&actor.kind];
        targets.iter().any(|target| {
            let reach = if target.flying {
                kind.air_range
            } else {
                kind.ground_range
            };
            reach > 0.
                && (actor.x - target.x).hypot(actor.y - target.y)
                    <= actor.radius + target.radius + reach
        })
    };
    let firing: Vec<_> = allies
        .iter()
        .copied()
        .filter(|a| in_reach(a, enemies))
        .collect();
    let incoming: Vec<_> = enemies
        .iter()
        .copied()
        .filter(|e| in_reach(e, allies))
        .collect();
    let local_disadvantage = match (firing.is_empty(), incoming.is_empty()) {
        (true, true) => None,
        (false, true) => Some(false),
        (true, false) => Some(true),
        (false, false) => {
            let (_, ours) = exposure(&incoming, &firing, data)?;
            let (_, theirs) = exposure(&firing, &incoming, data)?;
            Some(ours < theirs)
        }
    };
    Some(Exchange {
        local_disadvantage,
        first_loss,
        first_kill,
        allied_endurance,
        enemy_endurance,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn actor(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            health: 60.,
            ..Default::default()
        }
    }
    fn profiles() -> UnitData {
        let fighter = UnitType {
            movement_speed: 2.,
            attributes: vec![1],
            weapons: vec![Weapon {
                target_type: 1,
                attacks: 2,
                damage: 4.,
                speed: 1.,
                ..Default::default()
            }],
            ..Default::default()
        };
        let armored = UnitType {
            movement_speed: 2.,
            armor: 1.,
            weapons: vec![Weapon {
                target_type: 3,
                attacks: 1,
                damage: 5.,
                bonuses: vec![(1, 7.)],
                speed: 2.,
                ..Default::default()
            }],
            ..Default::default()
        };
        UnitData {
            units: [(1, fighter), (2, armored)].into(),
        }
    }
    #[test]
    fn arrival_and_group_losses_both_limit_relief() {
        let data = profiles();
        let a = actor(1, 1);
        let b = actor(2, 1);
        let enemy = actor(3, 2);
        let hall = actor(4, 2);
        let raid = [&enemy];
        // Two defenders clear this opponent in five seconds. The hall
        // lasts 30 seconds under the same attack. A solo duel is a tie.
        assert!(!can_relieve(&[&a], &raid, &hall, 0., None, &data));
        assert!(can_relieve(&[&a, &b], &raid, &hall, 24., None, &data));
        assert!(!can_relieve(&[&a, &b], &raid, &hall, 25., None, &data));
        assert!(!can_relieve(&[&a, &b], &raid, &hall, f32::NAN, None, &data));
        let mut weak = b.clone();
        weak.health = 1.;
        assert!(!can_relieve(
            &[&a, &weak],
            &[&enemy, &actor(5, 2)],
            &hall,
            0.,
            None,
            &data
        ));
    }

    #[test]
    fn relief_compares_both_squads_under_the_same_fire_assumption() {
        let data = profiles();
        let mut group = [actor(1, 1), actor(2, 1), actor(3, 1)];
        for u in &mut group {
            u.health = 40.;
        }
        let attackers = [actor(4, 1), actor(5, 1)];
        let raid = [&attackers[0], &attackers[1]];
        let mut hall = actor(6, 1);
        hall.health = 1000.;
        let can_save = |units: &[&Unit]| can_relieve(units, &raid, &hall, 1., None, &data);
        assert!(!can_save(&[&group[0], &group[1]]));
        let all = group.each_ref();
        assert!(can_save(&all));
        assert!(!can_relieve(&all, &raid, &hall, 1., Some(1.), &data));
        assert!(can_relieve(&all, &raid, &hall, 1., Some(20.), &data));
        let mut weak = group[0].clone();
        weak.health = 1.;
        assert!(!can_save(&[&weak, &group[1]]));
    }

    #[test]
    fn sustained_damage_can_finish_with_a_large_group_but_not_its_remnants() {
        let data = profiles();
        let a = actor(1, 1);
        let b = actor(2, 1);
        let guard = actor(3, 2);
        let mut structure = actor(4, 2);
        structure.health = 180.;
        assert_eq!(
            can_finish_raid(&[&a, &b], &[&guard], &structure, &data),
            Some(true)
        );
        assert_eq!(
            can_finish_raid(&[&a], &[&guard], &structure, &data),
            Some(false)
        );
        structure.shield = 200.;
        assert_eq!(
            can_finish_raid(&[&a, &b], &[&guard], &structure, &data),
            Some(false)
        );
        assert_eq!(can_finish_raid(&[&a], &[], &structure, &data), None);
    }

    #[test]
    fn a_raid_exit_requires_an_unanswered_loss_and_no_ready_finish() {
        assert!(end_raid(true, false, true, false));
        assert!(!end_raid(false, false, true, false));
        assert!(!end_raid(true, true, true, false));
        assert!(!end_raid(true, false, false, false));
        assert!(!end_raid(true, false, true, true));
    }

    #[test]
    fn armor_applies_per_hit_only_after_shields_and_bonuses_match_attributes() {
        let a = actor(1, 1);
        let mut b = actor(2, 2);
        b.shield = 16.;
        let x = estimate(&[&a], &[&b], &profiles()).unwrap();
        assert_eq!(
            x,
            Exchange {
                local_disadvantage: None,
                first_loss: 10.,
                first_kill: 12.,
                allied_endurance: 10.,
                enemy_endurance: 12.
            }
        );
        assert!(x.prefer_exit(true));
        assert!(!x.prefer_exit(false));
        let support = actor(3, 1);
        assert!(
            !estimate(&[&a, &support], &[&b], &profiles())
                .unwrap()
                .prefer_exit(true)
        );
    }
    #[test]
    fn a_fragile_front_unit_does_not_decide_the_whole_fight() {
        let mut a = actor(1, 1);
        a.health = 3.;
        let b = actor(2, 1);
        let c = actor(3, 1);
        let e = estimate(&[&a, &b], &[&c], &profiles()).unwrap();
        assert!(e.first_loss < e.first_kill);
        assert!(!e.prefer_exit(true));
    }
    #[test]
    fn delayed_support_and_deployed_weapons_do_not_force_an_exit() {
        let a = actor(1, 1);
        let b = Unit {
            x: 4.,
            ..actor(2, 1)
        };
        let c = Unit {
            x: 10.,
            ..actor(3, 1)
        };
        let mut data = profiles();
        data.units.get_mut(&1).unwrap().ground_range = 5.;
        let exchange = estimate(&[&a], &[&b, &c], &data).unwrap();
        assert!(exchange.allied_endurance < exchange.enemy_endurance);
        assert_eq!(exchange.local_disadvantage, Some(false));
        assert!(!exchange.prefer_exit(true));
        let c = Unit { x: 4., ..c };
        assert!(estimate(&[&a], &[&b, &c], &data).unwrap().prefer_exit(true));
        data.units.get_mut(&1).unwrap().movement_speed = 0.;
        assert!(estimate(&[&a], &[&b], &data).is_none());
    }

    #[test]
    fn duplicate_invisible_and_unarmed_units_do_not_establish_a_trade() {
        let a = actor(1, 1);
        let b = actor(2, 1);
        let data = profiles();
        let x = estimate(&[&a], &[&b], &data).unwrap();
        assert!(!x.prefer_exit(true));
        assert!(estimate(&[&a], &[], &data).is_none());
        assert!(estimate(&[&a, &a], &[&b], &data).is_none());
        assert!(estimate(&[&a], &[&actor(3, 99)], &data).is_none());
        assert!(estimate(&[&a], &[&Unit { flying: true, ..b }], &data).is_none());
    }
}
