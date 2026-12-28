//! A force firing on unarmed buildings can be out of range of the weapon killing it.
use super::*;
use crate::engagement::exposure;
use std::collections::{BTreeMap, HashSet};

fn deployed(kind: &UnitType) -> bool {
    !kind.structure && kind.movement_speed == 0. && kind.ground_range > 0.
}

fn marching(unit: &Unit, queued: Option<&HashSet<u64>>) -> bool {
    let attack = |o: &Order| matches!(o.ability, ATTACK | 3674);
    match unit.orders.as_slice() {
        [o] => attack(o),
        // SC2 inserts an auto-acquired target before the attack-move.
        [o, route] => {
            attack(o)
                && o.target != 0
                && attack(route)
                && route.point.is_some()
                && queued.is_some_and(|tags| !tags.contains(&unit.tag))
        }
        _ => false,
    }
}

impl intercept::Contact<'_> {
    // SC2 chooses the actual route. Estimate the travel cost to a firing
    // position, including shots from either side of a terrain obstruction.
    fn travel(&self, unit: &Unit, gun: &Unit, kind: &UnitType) -> Option<f32> {
        if in_reach(unit, kind, gun) {
            return Some(0.);
        }
        let from = xy(unit);
        let reach = f64::from(kind.ground_range + unit.radius + gun.radius);
        let bearing = direction(xy(gun), from);
        [0, 1, -1, 2, -2, 3, -3, 4, -4].into_iter().find_map(|i| {
            let end = step(xy(gun), bearing + f64::from(i) * FRAC_PI_8, reach);
            self.clear(unit, end)
                .then(|| distance_sq(from, end).sqrt() as f32 / kind.movement_speed)
        })
    }

    fn clear(&self, unit: &Unit, end: Point) -> bool {
        let from = xy(unit);
        self.map.walkable(from, end)
            && opens_hazards(from, end, unit, self.hazards)
            && self.enemies.iter().all(|u| {
                u.flying
                    || !self.data.units.get(&u.kind).is_some_and(|k| k.structure)
                    || opens_hazards(
                        from,
                        end,
                        unit,
                        &[Hazard {
                            point: xy(u),
                            radius: u.radius.into(),
                        }],
                    )
            })
    }

    fn screened(&self, unit: &Unit, k: &UnitType, gun: &Unit) -> Option<bool> {
        let mut building = false;
        for other in self.enemies {
            if other.tag == gun.tag {
                continue;
            }
            let Some(kind) = self.data.units.get(&other.kind) else {
                continue;
            };
            if in_reach(other, kind, unit) {
                return None;
            }
            building |= kind.structure && kind.weapons.is_empty() && in_reach(unit, k, other);
        }
        Some(building)
    }

    fn assault<'a>(
        &'a self,
        gun: &Unit,
        weapon: &UnitType,
        queued: Option<&HashSet<u64>>,
        remaining: &BTreeSet<u64>,
    ) -> Option<Vec<&'a Unit>> {
        let mut group = Vec::new();
        let mut last = 0_f32;
        let mut routes = Vec::new();
        let mut blocked = Vec::new();
        let mut distracted = false;
        for unit in remaining.iter().filter_map(|t| self.world.allies.get(t)) {
            let Some(k) = self.data.units.get(&unit.kind) else {
                continue;
            };
            if unit.flying
                || unit.health <= 0.
                || unit.lifted()
                || unit.progress < 1.
                || unit.hallucination
                || k.structure
                || k.movement_speed <= 0.
                || k.ground_range <= 1.
                || k.ground_range >= weapon.ground_range
                || !in_reach(gun, weapon, unit)
                || !marching(unit, queued)
                || overlapping(unit, self.hazards)
            {
                continue;
            }
            let Some(screen) = self.screened(unit, k, gun) else {
                continue;
            };
            distracted |= screen;
            if let Some(time) = self.travel(unit, gun, k) {
                if screen || time == 0. {
                    routes.push((unit, time));
                }
                last = last.max(time);
                group.push(unit);
            } else {
                blocked.push(unit);
            }
        }
        if !distracted || routes.is_empty() {
            return None;
        }
        // A rear unit may follow a peer through the opening. Never
        // count reinforcements separated by a cliff or an impact zone.
        for unit in blocked {
            let from = xy(unit);
            let speed = self.data.units[&unit.kind].movement_speed;
            let best = routes
                .iter()
                .filter(|(lead, _)| lead.kind == unit.kind)
                .filter(|(lead, _)| self.clear(unit, xy(lead)))
                .map(|(lead, time)| distance_sq(from, xy(lead)).sqrt() as f32 / speed + time)
                .min_by(f32::total_cmp);
            if let Some(time) = best {
                group.push(unit);
                last = last.max(time);
            }
        }
        if group.len() < 2 {
            return None;
        }
        // Compare the last arrival plus sustained fire to the time until
        // the group is lost. This estimate excludes splash and congestion.
        let (_, survive) = exposure(&[gun], &group, self.data)?;
        let (_, kill) = exposure(&group, &[gun], self.data)?;
        (last + kill < survive).then_some(group)
    }

    pub(super) fn close_on_guns(
        &self,
        queued: Option<&HashSet<u64>>,
        remaining: &mut BTreeSet<u64>,
        assignments: &mut BTreeMap<u64, Vec<u64>>,
    ) {
        for &gun in self.enemies {
            let Some(weapon) = self.data.units.get(&gun.kind) else {
                continue;
            };
            if !deployed(weapon)
                || gun.flying
                || gun.health <= 0.
                || gun.progress < 1.
                || self.world.dead_units.contains(&gun.tag)
                || !targetable(gun)
            {
                continue;
            }
            let Some(group) = self.assault(gun, weapon, queued, remaining) else {
                continue;
            };
            for unit in group {
                remaining.remove(&unit.tag);
                if !already_attacking(self.world, &[unit.tag], gun.tag) {
                    assignments.entry(gun.tag).or_default().push(unit.tag);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::Weapon;

    fn setup() -> (World, UnitData) {
        let fighter = |range, speed| UnitType {
            ground_range: range,
            movement_speed: speed,
            weapons: vec![Weapon {
                damage: 10.,
                target_type: 1,
                speed: 1.,
                attacks: 1,
                range,
                ..Default::default()
            }],
            ..Default::default()
        };
        let mut data = UnitData::default();
        data.units.insert(1, fighter(4., 2.));
        data.units.insert(2, fighter(10., 0.));
        data.units.insert(
            3,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let unit = |tag, kind, x, y| Unit {
            tag,
            kind,
            x,
            y,
            progress: 1.,
            health: 50.,
            ..Default::default()
        };
        let mut world = World::default();
        // Stay beyond the normal two-stride counterattack while the gun
        // can still fire on the whole group. Only the assault can close.
        world.enemies.insert(7, unit(7, 2, 12., 7.));
        world.enemies.insert(8, unit(8, 3, 5., 9.));
        for tag in 1..=3 {
            let mut actor = unit(tag, 1, 3., 5. + tag as f32);
            actor.orders.push(Order {
                ability: ATTACK,
                target: 8,
                point: None,
            });
            world.allies.insert(tag, actor);
        }
        (world, data)
    }

    fn redirects(w: &World, d: &UnitData, passable: bool) -> Vec<u64> {
        let map = super::super::assault_tests::terrain(passable);
        plan(w, d, &map, &[1, 2, 3])
            .into_iter()
            .filter(|p| p.order.target == 7)
            .flat_map(|p| p.tags)
            .collect()
    }

    #[test]
    fn commits_only_a_viable_group_with_a_route() {
        let (mut w, mut d) = setup();
        assert_eq!(redirects(&w, &d, true), [1, 2, 3]);
        assert!(redirects(&w, &d, false).is_empty());
        w.enemies.get_mut(&7).unwrap().health = 1000.;
        assert!(redirects(&w, &d, true).is_empty());
        w.enemies.get_mut(&7).unwrap().health = 50.;
        d.units.get_mut(&2).unwrap().movement_speed = 1.;
        assert!(redirects(&w, &d, true).is_empty());
    }

    #[test]
    fn ordinary_counterattack_can_still_reach_a_closer_gun() {
        let (mut w, d) = setup();
        let gun = w.enemies.get_mut(&7).unwrap();
        gun.health = 1000.;
        gun.x = 11.;
        assert_eq!(redirects(&w, &d, true), [1, 2, 3]);
    }

    #[test]
    fn other_fire_and_absent_buildings_leave_the_normal_policy_in_charge() {
        let (mut w, d) = setup();
        let mut other = w.enemies[&7].clone();
        other.tag = 9;
        w.enemies.insert(9, other);
        assert!(redirects(&w, &d, true).is_empty());
        w.enemies.remove(&9);
        w.enemies.remove(&8);
        assert!(redirects(&w, &d, true).is_empty());
    }

    #[test]
    fn preserves_real_queues_and_never_reissues_an_active_attack() {
        let (mut w, d) = setup();
        w.allies.get_mut(&1).unwrap().orders[0].target = 7;
        assert_eq!(redirects(&w, &d, true), [2, 3]);
        let actor = w.allies.get_mut(&2).unwrap();
        actor.orders.push(Order {
            ability: ATTACK,
            target: 0,
            point: Some((14., 7.)),
        });
        assert!(!marching(actor, None));
        assert!(!marching(actor, Some(&HashSet::from([2]))));
        assert!(marching(actor, Some(&HashSet::new())));
        actor.orders[1].ability = MOVE;
        assert!(!marching(actor, Some(&HashSet::new())));
    }
}
