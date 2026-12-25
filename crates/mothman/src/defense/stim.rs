//! Spend health between shots only against an armed unit already in reach.
use super::{Unit, UnitData, UnitType, in_reach};

pub(super) const UPGRADE: u32 = 15;
pub(super) const ACTIVATE: u32 = 3675;

pub(super) fn worthwhile(unit: &Unit, kind: &UnitType, enemies: &[&Unit], data: &UnitData) -> bool {
    let cost = match unit.kind {
        48 => 10., // Marine
        51 => 20., // Marauder
        _ => return false,
    };
    unit.health > cost
        && unit.health > unit.health_max * 0.5
        && !unit.buffs.iter().any(|b| matches!(*b, 24 | 27))
        && enemies.iter().any(|enemy| {
            in_reach(unit, kind, enemy)
                && data
                    .units
                    .get(&enemy.kind)
                    .is_some_and(|k| !k.structure && k.ground_range > 0.)
        })
}
