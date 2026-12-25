//! Local trial for mixed forces. Restrict only shooters that have a
//! reachable armed opponent against which bonus damage exceeds armor.
use super::{in_reach, targetable};
use crate::engagement::damage_per_hit;
use crate::world::{Unit, UnitData, UnitType};
use std::collections::{BTreeMap, BTreeSet};

pub(super) type Assignments = BTreeMap<u64, BTreeSet<u64>>;

pub(super) fn assignments(
    data: &UnitData,
    shooters: &[(&Unit, &UnitType)],
    enemies: &[&Unit],
) -> Assignments {
    let mut preferred = Assignments::new();
    for &(unit, kind) in shooters {
        let mut ground = kind
            .weapons
            .iter()
            .filter(|w| matches!(w.target_type, 1 | 3));
        let Some(weapon) = ground.next() else {
            continue;
        };
        if unit.flying || weapon.bonuses.is_empty() || ground.next().is_some() {
            continue;
        }
        for &enemy in enemies {
            if enemy.flying
                || enemy.health <= 0.
                || !targetable(enemy)
                || !in_reach(unit, kind, enemy)
            {
                continue;
            }
            let Some(victim) = data.units.get(&enemy.kind) else {
                continue;
            };
            if !victim.structure
                && victim.ground_range > 0.
                && damage_per_hit(weapon, victim)
                    .is_some_and(|(raw, life)| raw > weapon.damage && life > weapon.damage)
            {
                preferred.entry(unit.tag).or_default().insert(enemy.tag);
            }
        }
    }
    preferred
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::Weapon;

    #[test]
    fn only_a_real_bonus_in_reach_changes_the_assignment() {
        let specialist = Unit {
            tag: 1,
            ..Default::default()
        };
        let rifle = Unit {
            tag: 2,
            ..Default::default()
        };
        let target = Unit {
            tag: 3,
            kind: 110,
            health: 40.,
            x: 5.,
            ..Default::default()
        };
        let far = Unit {
            tag: 4,
            x: 5.1,
            ..target.clone()
        };
        let structure = Unit {
            tag: 5,
            kind: 19,
            ..target.clone()
        };
        let weapon = Weapon {
            target_type: 1,
            attacks: 1,
            damage: 10.,
            range: 5.,
            bonuses: vec![(2, 10.)],
            ..Default::default()
        };
        let gun = UnitType {
            ground_range: 5.,
            weapons: vec![weapon],
            ..Default::default()
        };
        let mut plain = gun.clone();
        plain.weapons[0].bonuses.clear();
        let mut data = UnitData::default();
        let victim = UnitType {
            ground_range: 4.,
            armor: 1.,
            attributes: vec![2],
            ..Default::default()
        };
        data.units.insert(
            19,
            UnitType {
                structure: true,
                ..victim.clone()
            },
        );
        data.units.insert(110, victim);
        let shooters = [(&specialist, &gun), (&rifle, &plain)];
        let enemies = [&target, &far, &structure];
        assert_eq!(
            assignments(&data, &shooters, &enemies),
            BTreeMap::from([(1, BTreeSet::from([3]))])
        );
        data.units.get_mut(&110).unwrap().armor = 10.;
        assert!(assignments(&data, &shooters, &enemies).is_empty());
    }
}
