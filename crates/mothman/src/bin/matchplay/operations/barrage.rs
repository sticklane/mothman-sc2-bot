//! Bring a column together before it enters overlapping fields of fire.
use super::*;

struct Gun {
    site: Point,
    reach: f32,
    supply: f32,
    until: u32,
}

impl Gun {
    fn gap(&self, u: &Unit) -> f32 {
        distance(xy(u), self.site) - self.reach - u.radius
    }
}

#[derive(Default)]
pub(super) struct Barrage(BTreeMap<u64, Gun>);

impl Barrage {
    fn observe(
        &mut self,
        world: &World,
        data: &UnitData,
        home: Point,
        visible: &[&Unit],
        force: &[&Unit],
    ) {
        self.0.retain(|tag, g| {
            !world.dead_units.contains(tag)
                && g.until > world.tick
                && world.visibility(g.site.0, g.site.1) != Some(2)
        });
        for u in visible {
            // A unit that packs up keeps its tag.
            self.0.remove(&u.tag);
            let Some(kind) = data.units.get(&u.kind) else {
                continue;
            };
            let travel = distance(home, xy(u));
            if kind.structure
                || kind.movement_speed > 0.
                || u.flying
                || u.lifted()
                || kind.ground_range <= 0.
                || kind.food_required <= 0.
                || travel <= 2. * HOME_RADIUS
            {
                continue;
            }
            // Allow time for news of the contact and a reinforcing march.
            // SC2 reports movement per 16 simulation loops.
            let speed = force
                .iter()
                .map(|u| data.units[&u.kind].movement_speed)
                .filter(|s| *s > 0.)
                .fold(f32::INFINITY, f32::min);
            let lifetime = (2. * 16. * travel / speed).ceil() as u32;
            self.0.insert(
                u.tag,
                Gun {
                    site: xy(u),
                    reach: kind.ground_range + u.radius,
                    supply: kind.food_required,
                    until: world.tick.saturating_add(lifetime),
                },
            );
        }
    }
}

impl Operations {
    pub(super) fn assemble_outside_fire(
        &mut self,
        world: &World,
        data: &UnitData,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        let (Some(home), Some(goal)) = (self.home, self.objective) else {
            return;
        };
        self.barrage.observe(world, data, home, visible, force);
        let guns = &self.barrage.0;
        if guns.len() < 2 {
            return;
        }
        // A delayed column stays in its tactical group. Only the strategic
        // attack route may be stopped, and only before it crosses into range.
        let mobile = |u: &Unit| {
            let k = &data.units[&u.kind];
            !u.flying && !u.lifted() && k.ground_range > 0. && k.movement_speed > 0.
        };
        // Measure every approach before holding anyone. A column entering
        // one field of fire may already have assembled at its neighbor.
        let approaches: Vec<_> = guns
            .values()
            .map(|gun| {
                let support: f32 = force
                    .iter()
                    .filter(|u| mobile(u) && gun.gap(u) <= ASSEMBLY_RADIUS)
                    .map(|u| data.units[&u.kind].food_required)
                    .sum();
                (gun, support)
            })
            .collect();
        let mut blocked = Vec::new();
        for &(gun, support) in &approaches {
            let covering = guns
                .values()
                .filter(|g| distance(gun.site, g.site) < gun.reach);
            if covering.clone().count() < 2 {
                continue;
            }
            let required = DEPARTURE_SUPPLY + covering.map(|g| g.supply).sum::<f32>();
            if support < required {
                blocked.push((gun, required));
            }
        }
        if blocked.is_empty() {
            return;
        }
        let mut stop = Vec::new();
        force.retain(|u| {
            let owned = self.retreat.owns_route(u);
            if !owned && !u.orders.is_empty() {
                return true;
            }
            let dest = u.orders.first().and_then(|o| o.point_xy()).unwrap_or(goal);
            if !mobile(u)
                || !blocked.iter().any(|&(gun, required)| {
                    gun.gap(u) <= ARRIVAL_RADIUS
                        && flank::clearance(xy(u), dest, gun.site) <= gun.reach + u.radius
                        && distance(dest, home) + HOME_RADIUS >= distance(gun.site, home)
                        && !approaches.iter().any(|&(other, support)| {
                            support >= required
                                && distance(gun.site, other.site) < gun.reach
                                && other.gap(u) <= ASSEMBLY_RADIUS
                        })
                })
                || guns.values().any(|g| g.gap(u) <= 0.)
                || in_local_combat(u, data, visible)
                || visible.iter().any(|e| {
                    data.units
                        .get(&e.kind)
                        .is_some_and(|k| mothman::defense::in_reach(e, k, u))
                })
            {
                return true;
            }
            if owned {
                stop.push(u.tag);
            }
            false
        });
        if !stop.is_empty() {
            external.push(Candidate {
                source: ARMY,
                intent: Intent::Routine,
                ability: 4,
                target: Target::None,
                tags: stop,
                value: 1,
                events: NonZeroU32::MIN,
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            health: 45.,
            progress: 1.,
            ..Unit::default()
        }
    }

    fn setup() -> (Operations, UnitData, [Unit; 2]) {
        let mut ops = Operations {
            home: Some((0., 0.)),
            objective: Some((80., 0.)),
            ..Operations::default()
        };
        ops.retreat.record(1, true);
        let gun = UnitType {
            food_required: 3.,
            ground_range: 13.,
            ..UnitType::default()
        };
        let soldier = UnitType {
            food_required: 1.,
            movement_speed: 3.,
            ground_range: 5.,
            ..UnitType::default()
        };
        let data = UnitData {
            units: [(32, gun), (48, soldier)].into(),
            ..UnitData::default()
        };
        (ops, data, [unit(50, 32, 60.), unit(51, 32, 62.)])
    }

    fn march(tag: u64) -> Unit {
        let mut u = unit(tag, 48, 44.);
        u.orders.push(Order::point(ATTACK, 80., 0.));
        u
    }

    #[test]
    fn only_an_owned_march_gets_a_stop_and_idle_support_waits() {
        let (mut ops, data, guns) = setup();
        let lead = march(1);
        let mut queued = march(2);
        ops.retreat.record(2, true);
        queued.orders.push(Order::default());
        let manual = march(3);
        let mut back = march(4);
        ops.retreat.record(4, true);
        back.orders[0].target = mothman::world::OrderTarget::from_point_raw(0., 0.);
        let mut parallel = march(7);
        ops.retreat.record(7, true);
        parallel.orders[0].target = mothman::world::OrderTarget::from_point_raw(44., 80.);
        let idle = unit(5, 48, 44.);
        let exposed = unit(6, 48, 50.);
        let mut force = vec![&lead, &queued, &manual, &back, &idle, &exposed, &parallel];
        let mut orders = Vec::new();
        ops.assemble_outside_fire(
            &World::default(),
            &data,
            &[&guns[0], &guns[1]],
            &mut force,
            &mut orders,
        );
        assert_eq!(force, [&queued, &manual, &back, &exposed, &parallel]);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [1]);
        assert_eq!(orders[0].ability, 4);
    }

    #[test]
    fn nearby_backing_or_local_combat_releases_the_column() {
        let (mut ops, data, guns) = setup();
        let mut force: Vec<_> = (1..=10).map(march).collect();
        let mut orders = Vec::new();
        let mut column = force.iter().collect();
        ops.assemble_outside_fire(
            &World::default(),
            &data,
            &[&guns[0], &guns[1]],
            &mut column,
            &mut orders,
        );
        assert_eq!(column.len(), 10);
        force.truncate(1);
        let contact = unit(90, 48, 45.);
        let mut column = force.iter().collect();
        ops.assemble_outside_fire(
            &World::default(),
            &data,
            &[&contact],
            &mut column,
            &mut orders,
        );
        assert_eq!(column.len(), 1);
        assert!(orders.is_empty());
    }

    #[test]
    fn overlapping_guns_share_a_column_regardless_of_tag_order() {
        for reverse in [false, true] {
            let (mut ops, data, mut guns) = setup();
            guns[1].x = 72.;
            if reverse {
                guns[0].tag = 52;
            }
            // Only the lead is at the second edge. The rest of the
            // column is already assembled at the first.
            let mut column: Vec<_> = (1..=10).map(march).collect();
            for u in &mut column {
                (u.x, u.y) = if u.tag == 1 { (66., -15.) } else { (56., -16.) };
                u.orders[0].target = mothman::world::OrderTarget::from_point_raw(66., 0.);
                ops.retreat.record(u.tag, true);
            }
            let mut force: Vec<_> = column.iter().collect();
            let mut orders = Vec::new();
            ops.assemble_outside_fire(
                &World::default(),
                &data,
                &[&guns[0], &guns[1]],
                &mut force,
                &mut orders,
            );
            assert!(orders.is_empty());
            assert_eq!(force.len(), 10);

            // Counting the same lead twice would release nine as well.
            force.pop();
            ops.assemble_outside_fire(&World::default(), &data, &[], &mut force, &mut orders);
            assert_eq!(orders[0].tags, (1..=9).collect::<Vec<_>>());
            assert!(force.is_empty());
        }
    }

    #[test]
    fn backing_on_the_far_side_does_not_release_an_isolated_march() {
        let (mut ops, data, mut guns) = setup();
        guns[1].x = 72.;
        let mut troops = vec![march(1)];
        troops.extend((2..=11).map(|tag| unit(tag, 48, 88.)));
        let mut force: Vec<_> = troops.iter().collect();
        let mut orders = Vec::new();
        ops.assemble_outside_fire(
            &World::default(),
            &data,
            &[&guns[0], &guns[1]],
            &mut force,
            &mut orders,
        );
        assert_eq!(orders[0].tags, [1]);
        assert_eq!(force.len(), 10);
    }

    #[test]
    fn sightings_expire_and_packing_or_death_clears_the_gun() {
        let (mut ops, data, guns) = setup();
        let lead = march(1);
        let mut world = World::default();
        let mut stopped = |world: &World, enemies: &[&Unit]| {
            let mut orders = Vec::new();
            ops.assemble_outside_fire(world, &data, enemies, &mut vec![&lead], &mut orders);
            !orders.is_empty()
        };
        assert!(!stopped(&world, &[&guns[0]]));
        assert!(stopped(&world, &[&guns[1]]));
        world.tick = 1;
        assert!(stopped(&world, &[]));
        let packed = unit(50, 48, 60.);
        assert!(!stopped(&world, &[&packed]));
        assert!(stopped(&world, &[&guns[0]]));
        world.tick = 1000;
        assert!(!stopped(&world, &[]));
        assert!(stopped(&world, &[&guns[0], &guns[1]]));
        world.dead_units.push(51);
        assert!(!stopped(&world, &[]));
    }
}
